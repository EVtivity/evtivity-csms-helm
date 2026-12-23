// Renders the chart with helm template and checks who may call whom: the AuthorizationPolicies of
// istio.mesh=ambient and the NetworkPolicies of networkPolicy.enabled, both from the helper
// evtivity-csms.connections.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { parseAllDocuments } from 'yaml';

const chart = new URL('..', import.meta.url).pathname;
const key = 'placeholderplaceholderplaceholder12';
const SECRETS = {
  'secrets.databaseUrl': 'postgres://u:p@db:5432/evtivity',
  'secrets.jwtSecret': key,
  'secrets.settingsEncryptionKey': key,
  'initialAdmin.password': 'PlaceholderPassw0rd!',
  ...Object.fromEntries(['api', 'ocpp', 'ocpi', 'worker', 'css'].map((s) => [`secrets.redisUrls.${s}`, `redis://${s}:p@r:6379`])),
};
const BUNDLED = { 'dependencies.postgresHost': 't-postgresql', 'dependencies.redisHost': 't-redis-master' };
const EVERYTHING = {
  ...BUNDLED,
  'css.enabled': true,
  'ocpi.enabled': true,
  'ocpiSim.enabled': true,
  'ocpiCpoSim.enabled': true,
  'monitoring.enabled': true,
  'monitoring.loki.enabled': true,
  'monitoring.alloy.enabled': true,
  'monitoring.grafana.adminPassword': 'PlaceholderGrafana1',
  'ocpp.tls.enabled': true,
  'ocpp.tls.certSecret': 't-ocpp-tls',
  'css.tls.enabled': true,
  'css.tls.certSecret': 't-css-tls',
  'credentialRotation.enabled': true,
  'credentialRotation.database.admin.passwordSecret.name': 'pg',
  'credentialRotation.redis.admin.passwordSecret.name': 'redis',
  'worker.env.octtOcspResponderUrl': 'http://t-worker:7110/ocsp',
  'seedDemo.enabled': true,
  'seedDemo.confirmed': true,
  'payments.allowSimulatedProvider': true,
};
const MESH = { 'istio.enabled': true, 'istio.mesh': 'ambient' };
const POLICIES = { 'networkPolicy.enabled': true };
const GATEWAY = 'gateway';

function template(values, dir = chart, flags = []) {
  const args = ['template', 't', dir, '--namespace', 'ns', ...flags];
  for (const [k, v] of Object.entries({ fullnameOverride: 't', ...SECRETS, ...values })) args.push('--set', `${k}=${v}`);
  return spawnSync('helm', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
}
function render(values) {
  const run = template(values);
  assert.equal(run.status, 0, run.stderr);
  return parseAllDocuments(run.stdout).map((d) => d.toJS()).filter((d) => d != null);
}
const refused = (values, message) => {
  const run = template(values);
  assert.notEqual(run.status, 0, JSON.stringify(values));
  assert.match(run.stderr, message);
};
const ofKind = (docs, kind) => docs.filter((d) => d.kind === kind);
/** The component a label selector picks: ours by name, the bundled databases by their release. */
function component(labels) {
  assert.deepEqual(Object.keys(labels).sort(), ['app.kubernetes.io/instance', 'app.kubernetes.io/name']);
  const name = labels['app.kubernetes.io/name'];
  const instance = labels['app.kubernetes.io/instance'];
  if (name === 'postgresql' || name === 'redis') {
    assert.equal(instance, `t-${name}`);
    return name;
  }
  assert.equal(instance, 't');
  return name.replace(/^evtivity-csms-/, '');
}
const row = (listener, port, callers) => `${listener}:${port} < ${callers == null ? 'everyone' : [...callers].sort().join(' ')}`;

/** "listener:port < callers" of every rule, and "listener" of a policy that admits nobody. */
function meshRows(docs) {
  return ofKind(docs, 'AuthorizationPolicy').flatMap(({ spec }) => {
    const listener = component(spec.selector.matchLabels);
    assert.equal(spec.action, 'ALLOW');
    if (spec.rules == null) return [listener];
    return spec.rules.map(({ from, to }) => {
      const callers = from?.[0].source.principals.map((p) => {
        const [, account] = /^cluster\.local\/ns\/ns\/sa\/t-(.+)$/.exec(p);
        return account === 'istio' ? GATEWAY : account;
      });
      if (from != null) assert.ok(callers.length > 0);
      return row(listener, to[0].operation.ports.join(), callers);
    });
  }).sort();
}
function policyRows(docs) {
  return ofKind(docs, 'NetworkPolicy').flatMap(({ spec }) => {
    const listener = component(spec.podSelector.matchLabels);
    assert.deepEqual(spec.policyTypes, ['Ingress']);
    if (spec.ingress == null) return [listener];
    return spec.ingress.map(({ from, ports }) => {
      // An empty list of peers would admit everyone.
      assert.notStrictEqual(from, null);
      const callers = from?.map((peer) => (peer.namespaceSelector ? GATEWAY : component(peer.podSelector.matchLabels)));
      return row(listener, ports.map((p) => p.port).join(), callers);
    });
  }).sort();
}

const DATABASE_USERS = ['api', 'ocpp', 'ocpi', 'worker', 'css', 'credential-rotation'];
const TABLE = [
  row('api', 7102, [GATEWAY, 'portal', 'worker']),
  row('api', 9091, ['prometheus']),
  row('ocpp', 7103, [GATEWAY, 'css', 'worker']),
  row('ocpp', 8443, null),
  row('ocpi', 7104, [GATEWAY, 'ocpi-sim', 'ocpi-cpo-sim']),
  row('ocpi-sim', 7105, ['ocpi']),
  row('ocpi-cpo-sim', 7106, ['ocpi']),
  row('worker', 9092, ['prometheus']),
  row('worker', 7110, ['ocpp']),
  row('csms', 7100, [GATEWAY]),
  row('portal', 7101, [GATEWAY]),
  row('prometheus', 9090, ['grafana']),
  row('loki', 3100, ['grafana', 'alloy']),
  row('postgresql', 5432, [...DATABASE_USERS, 'migrate', 'seed-settings', 'seed-admin', 'seed-demo']),
  row('redis', 6379, [...DATABASE_USERS, 'redis-acl-sync']),
  'css',
  'grafana',
  'alloy',
].sort();

test('both kinds of rules hold the connections the services need', () => {
  assert.deepEqual(meshRows(render({ ...EVERYTHING, ...MESH })), TABLE);
  assert.deepEqual(policyRows(render({ ...EVERYTHING, ...POLICIES })), TABLE);
});

test('both kinds of rules follow the values, with no rule for a service that is off', () => {
  const variants = [
    {},
    BUNDLED,
    { ...BUNDLED, 'api.port': 8102, 'ocpp.port': 8103 },
    { ...EVERYTHING, 'monitoring.loki.enabled': false, 'monitoring.alloy.enabled': false },
    { ...EVERYTHING, 'ocpi.enabled': false, 'css.enabled': false, 'ocpp.tls.enabled': false },
    { 'gatewayAPI.enabled': false },
  ];
  for (const values of variants) {
    assert.deepEqual(meshRows(render({ ...values, ...MESH })), policyRows(render({ ...values, ...POLICIES })));
  }
  const rows = meshRows(render({ ...MESH }));
  assert.deepEqual(rows, ['api:7102 < gateway portal worker', 'csms:7100 < gateway', 'ocpp:7103 < gateway worker', 'portal:7101 < gateway', 'worker']);
  // Without a gateway its rows go: an empty list of callers would admit everyone.
  assert.deepEqual(meshRows(render({ ...MESH, 'gatewayAPI.enabled': false })), ['api:7102 < portal worker', 'csms', 'ocpp:7103 < worker', 'portal', 'worker']);
  assert.ok(meshRows(render({ ...BUNDLED, ...MESH, 'api.port': 8102 })).includes('api:8102 < gateway portal worker'));
  // The same when the user brings a Gateway but names none.
  const unnamed = { 'gatewayAPI.gateway.create': false, 'api.env.trustProxy': '10.0.0.0/8' };
  for (const rows of [meshRows(render({ ...MESH, ...unnamed })), policyRows(render({ ...POLICIES, ...unnamed }))]) {
    assert.deepEqual(rows, ['api:7102 < portal worker', 'csms', 'ocpp:7103 < worker', 'portal', 'worker']);
  }
  // An external database has no pod to protect.
  assert.ok(!meshRows(render({ ...EVERYTHING, ...MESH, 'dependencies.postgresHost': 'db.example.com' })).some((r) => r.startsWith('postgresql')));
});

test('every container port has a rule, or only the kubelet and port-forward use it', () => {
  const docs = render({ ...EVERYTHING, ...MESH });
  const ruled = new Set(meshRows(docs).map((r) => r.split(' ')[0]));
  const open = [];
  for (const d of ofKind(docs, 'Deployment')) {
    const name = d.metadata.name.replace(/^t-/, '');
    for (const kind of ['AuthorizationPolicy', 'PeerAuthentication']) {
      assert.ok(ofKind(docs, kind).some((p) => p.metadata.name === d.metadata.name), `${kind} of ${name}`);
    }
    for (const c of d.spec.template.spec.containers) {
      for (const p of c.ports ?? []) if (!ruled.has(`${name}:${p.containerPort}`)) open.push(`${name}:${p.containerPort}`);
    }
  }
  assert.deepEqual(open.sort(), ['alloy:12345', 'css:8082', 'grafana:3000', 'ocpp:8081']);
});

/** Every pod template with its owner: Deployments, jobs and the rotation CronJob. */
const pods = (docs) =>
  docs
    .map((d) => [d, d.kind === 'CronJob' ? d.spec.jobTemplate.spec.template : ['Deployment', 'Job'].includes(d.kind) ? d.spec.template : null])
    .filter(([, t]) => t != null);

test('every pod joins the mesh with an account of its own, and no selector changes', () => {
  const docs = render({ ...EVERYTHING, ...MESH });
  const accounts = new Map(ofKind(docs, 'ServiceAccount').map((d) => [d.metadata.name, d]));
  const all = pods(docs);
  assert.equal(all.length, 20);
  for (const [d, template] of all) {
    assert.equal(template.metadata.labels['istio.io/dataplane-mode'], 'ambient', d.metadata.name);
    assert.equal(template.spec.serviceAccountName, d.metadata.name);
    const account = accounts.get(d.metadata.name);
    assert.equal(account.automountServiceAccountToken, false);
    // A hook before the release exists needs an account that is created before it.
    if (d.metadata.annotations?.['helm.sh/hook']?.startsWith('pre-')) {
      assert.equal(account.metadata.annotations['helm.sh/hook'], d.metadata.annotations['helm.sh/hook']);
      assert.ok(Number(account.metadata.annotations['helm.sh/hook-weight']) < Number(d.metadata.annotations['helm.sh/hook-weight']));
    } else {
      // Accounts of the mesh outlive it: a Deployment keeps their name after Helm removed it.
      const own = ['t-alloy', 't-credential-rotation'].includes(d.metadata.name);
      assert.equal(account.metadata.annotations?.['helm.sh/resource-policy'], own ? undefined : 'keep', d.metadata.name);
    }
  }
  const withToken = all.filter(([, t]) => t.spec.automountServiceAccountToken).map(([d]) => d.metadata.name);
  assert.deepEqual(withToken.sort(), ['t-alloy', 't-credential-rotation', 't-credentials-init', 't-redis-acl-sync']);
  for (const d of ofKind(docs, 'Deployment')) component(d.spec.selector.matchLabels);
  for (const d of ofKind(docs, 'Service')) component(d.spec.selector);
});

test('station TLS from outside passes: only port 8443 of the OCPP pods accepts it', () => {
  const peers = ofKind(render({ ...EVERYTHING, ...MESH }), 'PeerAuthentication');
  for (const { spec } of peers) {
    assert.equal(spec.mtls.mode, 'STRICT');
    const ports = component(spec.selector.matchLabels) === 'ocpp' ? { 8443: { mode: 'PERMISSIVE' } } : undefined;
    assert.deepEqual(spec.portLevelMtls, ports);
  }
});

test('PERMISSIVE puts the pods into the mesh and refuses nothing', () => {
  const docs = render({ ...EVERYTHING, ...MESH, 'istio.peerAuthentication.mode': 'PERMISSIVE' });
  assert.equal(ofKind(docs, 'AuthorizationPolicy').length, 0);
  for (const { spec } of ofKind(docs, 'PeerAuthentication')) assert.deepEqual(spec.mtls, { mode: 'PERMISSIVE' });
  for (const [, template] of pods(docs)) assert.equal(template.metadata.labels['istio.io/dataplane-mode'], 'ambient');
});

test('neither option changes anything while it is off', () => {
  const kinds = ['AuthorizationPolicy', 'PeerAuthentication', 'NetworkPolicy'];
  for (const values of [EVERYTHING, { ...EVERYTHING, 'istio.enabled': true }, { ...EVERYTHING, 'istio.enabled': true, 'istio.mesh': 'none' }]) {
    const docs = render(values);
    assert.ok(!docs.some((d) => kinds.includes(d.kind)));
    assert.deepEqual(ofKind(docs, 'ServiceAccount').map((d) => d.metadata.name).sort(), ['t-alloy', 't-credential-rotation', 't-credentials-init', 't-redis-acl-sync']);
    for (const [d, template] of pods(docs)) {
      assert.ok(!('istio.io/dataplane-mode' in template.metadata.labels));
      assert.ok(template.spec.serviceAccountName == null || template.spec.automountServiceAccountToken, d.metadata.name);
    }
  }
  // Network policies add policies and touch no pod, so turning them on restarts nothing.
  const without = render(EVERYTHING);
  assert.deepEqual(render({ ...EVERYTHING, ...POLICIES }).filter((d) => d.kind !== 'NetworkPolicy'), without);
});

test('names the gateway that Envoy Gateway or the user runs', () => {
  const gatewayPeers = (values) =>
    ofKind(render({ ...POLICIES, ...values }), 'NetworkPolicy').find((d) => d.metadata.name === 't-csms').spec.ingress[0].from;
  const envoy = (name, namespace) => ({
    namespaceSelector: { matchLabels: { 'kubernetes.io/metadata.name': 'envoy-gateway-system' } },
    podSelector: { matchLabels: { 'gateway.envoyproxy.io/owning-gateway-name': name, 'gateway.envoyproxy.io/owning-gateway-namespace': namespace } },
  });
  assert.deepEqual(gatewayPeers({}), [envoy('t', 'ns')]);
  const own = { 'gatewayAPI.gateway.create': false, 'gatewayAPI.parentRefs[0].name': 'shared', 'gatewayAPI.parentRefs[0].namespace': 'infra', 'api.env.trustProxy': '10.0.0.0/8' };
  assert.deepEqual(gatewayPeers(own), [envoy('shared', 'infra')]);
  assert.deepEqual(gatewayPeers({ 'networkPolicy.gatewayFrom[0].ipBlock.cidr': '10.1.0.0/16' }), [{ ipBlock: { cidr: '10.1.0.0/16' } }]);
  const principals = ofKind(render({ ...MESH, ...own }), 'AuthorizationPolicy').find((d) => d.metadata.name === 't-csms').spec.rules[0].from[0].source.principals;
  assert.deepEqual(principals, ['cluster.local/ns/infra/sa/shared-istio']);
});

test('refuses values that would protect nothing', () => {
  refused({ 'istio.enabled': true, 'istio.mesh': 'sidecar' }, /istio\.mesh "sidecar" is not supported/);
  refused({ 'istio.mesh': 'sidecar' }, /istio\.mesh "sidecar" is not supported/);
  refused({ 'istio.mesh': 'ambient' }, /needs istio\.enabled=true/);
  refused({ ...MESH, 'istio.peerAuthentication.mode': 'DISABLE' }, /mode "DISABLE" is not supported/);
  refused({ ...POLICIES, 'istio.enabled': true }, /With Istio set istio\.mesh=ambient/);
  refused({ ...POLICIES, ...MESH }, /With Istio set istio\.mesh=ambient/);
});

test('the simulator reaches the station TLS port through the Service it names', () => {
  const docs = render(EVERYTHING);
  const url = new URL(ofKind(docs, 'ConfigMap').find((d) => d.metadata.name === 't-config').data.OCPP_TLS_SERVER_URL);
  const service = ofKind(docs, 'Service').find((d) => d.metadata.name === url.hostname);
  assert.ok(service.spec.ports.some((p) => String(p.port) === url.port));
  assert.ok(!ofKind(render({}), 'Service').some((d) => d.spec.ports.some((p) => p.port === 8443)));
});

/**
 * A copy of the chart that renders what helm template cannot: the install notes as a document, and
 * the answers of the cluster to lookup, by kind.
 */
function chartCopy(t, cluster = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'chart-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  for (const name of ['Chart.yaml', 'values.yaml', 'templates', 'files', 'redis', 'dashboards', 'alerting']) {
    cpSync(join(chart, name), join(dir, name), { recursive: true });
  }
  for (const file of ['templates/_helpers.tpl', 'templates/istio/switch-guard.yaml']) {
    const text = readFileSync(join(dir, file), 'utf8');
    const answered = text.replace(/\(?lookup "[^"]+" "(\w+)" \S+ (?:""|\$name|\.Release\.Namespace)\)?/g, (_, kind) => `(\`${JSON.stringify(cluster[kind] ?? {})}\` | fromJson)`);
    assert.doesNotMatch(answered, /lookup "/);
    writeFileSync(join(dir, file), answered);
  }
  const notes = readFileSync(join(chart, 'templates/NOTES.txt'), 'utf8');
  writeFileSync(join(dir, 'templates/zz-notes.yaml'), `{{- define "zz.notes" }}${notes}{{ end -}}\nkind: Notes\ntext: {{ include "zz.notes" . | quote }}\n`);
  return dir;
}
function renderCopy(values, dir) {
  const run = template(values, dir);
  assert.equal(run.status, 0, run.stderr);
  return parseAllDocuments(run.stdout).map((d) => d.toJS()).filter((d) => d != null);
}
const notesOf = (docs) => docs.find((d) => d.kind === 'Notes').text;

test('the install notes say whether the traffic is protected', (t) => {
  const dir = chartCopy(t);
  const notes = (values) => notesOf(renderCopy(values, dir));
  assert.match(notes({}), /not encrypted and not restricted/);
  assert.match(notes(POLICIES), /not encrypted\. Network policies let/);
  assert.match(notes({ ...MESH, 'istio.peerAuthentication.mode': 'PERMISSIVE' }), /WARNING: the traffic between the services is NOT protected yet/);
  assert.match(notes({ ...MESH, ...BUNDLED }), /encrypted, and each service accepts only/);
  assert.doesNotMatch(notes({ ...MESH, ...BUNDLED }), /external PostgreSQL/);
  assert.match(notes(MESH), /external PostgreSQL or Redis is not covered: use TLS/);
});

test('an upgrade keeps the earlier rules where the operator put the pods into a mesh', (t) => {
  const istio = { ...EVERYTHING, 'istio.enabled': true };
  const kinds = ['AuthorizationPolicy', 'PeerAuthentication'];
  const gateway = 'cluster.local/ns/ns/sa/t-istio';
  const pod = 'cluster.local/ns/ns/sa/default';
  const namespace = (labels) => chartCopy(t, { Namespace: { metadata: { labels } } });
  const sidecars = [{ 'istio-injection': 'enabled' }, { 'istio.io/rev': 'stable' }].map((labels) => [istio, namespace(labels)]);
  for (const [values, dir] of [
    ...sidecars,
    [istio, namespace({ 'istio.io/dataplane-mode': 'ambient' })],
    // What helm template and Argo CD can see: the values alone.
    [{ ...istio, 'istio.keepEarlierRules': true }, chartCopy(t)],
    [{ ...istio, 'worker.podAnnotations.sidecar\\.istio\\.io/inject': true }, chartCopy(t)],
  ]) {
    const docs = renderCopy(values, dir);
    assert.deepEqual(ofKind(docs, 'PeerAuthentication').map((d) => [d.metadata.name, d.spec]), [['t', { mtls: { mode: 'STRICT' } }]]);
    const rules = Object.fromEntries(ofKind(docs, 'AuthorizationPolicy').map((d) => [d.metadata.name, d.spec.rules[0].from.map((f) => f.source.principals.join())]));
    assert.deepEqual(rules, {
      't-api': [gateway], 't-ocpp': [gateway, pod], 't-ocpi': [gateway, pod], 't-csms': [gateway], 't-portal': [gateway],
      't-css': [gateway], 't-ocpi-sim': [gateway], 't-ocpi-cpo-sim': [gateway],
    });
    // The rules name the account default, so the pods must keep it.
    for (const [d, pt] of pods(docs)) if (d.kind === 'Deployment' && d.metadata.name !== 't-alloy') assert.equal(pt.spec.serviceAccountName, undefined);
    assert.match(notesOf(docs), /keeps\s+the rules of earlier releases[\s\S]*istio\.mesh=ambient as the way forward/);
    assert.ok(!renderCopy({ ...values, 'istio.enabled': false }, dir).some((d) => kinds.includes(d.kind)));
  }
  for (const [values, dir] of sidecars) {
    const both = template({ ...values, ...MESH }, dir);
    assert.notEqual(both.status, 0);
    assert.match(both.stderr, /still injects sidecars into the namespace ns/);
  }
  for (const labels of [{}, { 'istio-injection': 'disabled' }, { 'istio-injection': 'disabled', 'istio.io/rev': 'stable' }, { 'istio.io/dataplane-mode': 'none' }]) {
    assert.ok(!renderCopy(istio, namespace(labels)).some((d) => kinds.includes(d.kind)));
  }
});

test('never renders STRICT while a bundled database is outside the mesh', (t) => {
  const database = (name, labels, phase = 'Running') => ({
    metadata: { name: `t-${name}-0`, labels: { 'app.kubernetes.io/instance': `t-${name}`, 'app.kubernetes.io/name': name, ...labels } },
    status: { phase },
  });
  const inMesh = { 'istio.io/dataplane-mode': 'ambient' };
  const cluster = (...items) => chartCopy(t, { Pod: { items } });
  for (const flags of [[], ['--is-upgrade']]) {
    const outside = cluster(database('postgresql', inMesh), database('redis', {}));
    const strict = template({ ...BUNDLED, ...MESH }, outside, flags);
    assert.match(strict.stderr, /t-redis-0 is not in the mesh, so its connections would not be encrypted/);
    const open = { ...BUNDLED, ...MESH, 'istio.peerAuthentication.mode': 'PERMISSIVE' };
    assert.match(notesOf(renderCopy(open, outside)), /Not in the mesh: t-redis-0\./);
    assert.equal(template({ ...BUNDLED, ...MESH }, cluster(database('postgresql', inMesh), database('redis', inMesh)), flags).status, 0);
    // Only the databases this release uses count.
    assert.equal(template({ ...BUNDLED, ...MESH, 'dependencies.redisHost': 'cache.example.com' }, outside, flags).status, 0);
  }
});

test('takes only the Services of the namespace for the bundled databases', () => {
  const listeners = (host) => meshRows(render({ ...MESH, 'dependencies.postgresHost': host })).filter((r) => r.startsWith('postgresql')).length;
  for (const host of ['t-postgresql', 't-postgresql.ns', 't-postgresql.ns.svc', 't-postgresql.ns.svc.cluster.local']) assert.equal(listeners(host), 1, host);
  for (const host of ['t-postgresql.example.com', 't-postgresql.other', 't-postgresql.other.svc', 'x-t-postgresql', '']) assert.equal(listeners(host), 0, host);
});

test('refuses to turn the encryption on or off in one step', (t) => {
  const pod = (name, labels, phase = 'Running') => ({
    metadata: { name, labels: { 'app.kubernetes.io/instance': 't', 'app.kubernetes.io/part-of': 'evtivity-csms', ...labels } },
    status: { phase },
  });
  const inMesh = { 'istio.io/dataplane-mode': 'ambient' };
  const upgrade = (values, cluster, ...flags) => template(values, chartCopy(t, cluster), ['--is-upgrade', '--api-versions', 'security.istio.io/v1/PeerAuthentication', ...flags]);
  const old = { Pod: { items: [pod('new', inMesh), pod('old', {})] } };
  const permissive = { ...MESH, 'istio.peerAuthentication.mode': 'PERMISSIVE' };

  assert.match(upgrade(MESH, old).stderr, /pod old is not in the mesh yet/);
  assert.equal(upgrade(permissive, old).status, 0);
  // Finished pods and pods of others do not count, and a pod that fails to start blocks no upgrade.
  const others = { Pod: { items: [pod('new', inMesh, 'Pending'), pod('job', {}, 'Succeeded'), pod('other', { 'app.kubernetes.io/instance': 'x' }), { metadata: { name: 'bare' }, status: { phase: 'Running' } }] } };
  assert.equal(upgrade(MESH, others).status, 0);

  const deployment = (labels) => ({ spec: { template: { metadata: { labels } } } });
  const on = (mode) => ({ Deployment: deployment(inMesh), PeerAuthentication: { spec: { mtls: { mode } } } });
  const istio = { 'istio.enabled': true };
  assert.match(upgrade(istio, on('STRICT')).stderr, /accept encrypted connections only/);
  assert.equal(upgrade(istio, on('PERMISSIVE')).status, 0);
  // An install of an earlier release has a STRICT PeerAuthentication, but no pod in the mesh.
  assert.equal(upgrade(istio, { ...on('STRICT'), Deployment: deployment({}) }).status, 0);
});

// Runs the rendered wait commands against small servers, with nc and sh of this machine.
test('in the mesh a pod waits until the bundled databases answer', async () => {
  const waits = (values) =>
    pods(render({ ...EVERYTHING, ...values })).flatMap(([d, p]) =>
      (p.spec.initContainers ?? []).map((c) => [`${d.metadata.name} ${c.name}`, c.command[2]]));
  const open = /^until nc -z t-(postgresql 5432|redis-master 6379); do echo "waiting for (postgres|redis)\.\.\."; sleep 2; done$/;
  for (const [name, command] of waits({})) assert.match(command, open, name);
  // An external server keeps the plain check: nothing says how it answers.
  const external = waits({ ...MESH, 'dependencies.postgresHost': 'db.example.com', 'dependencies.redisHost': 'cache.example.com' });
  for (const [, command] of external) assert.match(command, /^until nc -z /);

  const inMesh = waits(MESH);
  assert.equal(inMesh.length, 14);
  const command = (name, values = {}) => waits({ ...MESH, ...values }).find(([n]) => n === `t-api wait-for-${name}`)[1];
  const rediss = Object.fromEntries(['api', 'ocpp', 'ocpi', 'worker', 'css'].map((u) => [`secrets.redisUrls.${u}`, `rediss://${u}:p@r:6379`]));
  const hellos = {
    postgres: [command('postgres'), Buffer.from([0, 0, 0, 8, 4, 210, 22, 47])],
    redis: [command('redis'), Buffer.from('PING\r\n')],
    tls: [command('redis', { 'redisTls.enabled': true, 'redisTls.caSecret': 'ca', ...rediss }), Buffer.from('160301000501000001ff', 'hex')],
  };
  for (const [name, [text, hello]] of Object.entries(hellos)) {
    const check = /^until (.*); do echo/.exec(text)[1];
    for (const answers of [true, false]) {
      let received = Buffer.alloc(0);
      const server = createServer({ allowHalfOpen: true }, (socket) => {
        socket.on('data', (data) => {
          received = Buffer.concat([received, data]);
          socket.end(answers ? 'N' : undefined);
        });
        socket.on('end', () => socket.end());
        socket.on('error', () => {});
      });
      await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
      const local = check.replace(/t-(postgresql 5432|redis-master 6379)/, `127.0.0.1 ${server.address().port}`);
      const status = await new Promise((resolve) => spawn('sh', ['-c', local]).on('close', resolve));
      server.close();
      assert.deepEqual(received, hello, name);
      assert.equal(status === 0, answers, name);
    }
  }
});
