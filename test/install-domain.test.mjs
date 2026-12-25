// scripts/install.sh: the domain, its certificate, the trusted range of the gateway, and moving a
// running install (scripts/domain.sh).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { parse } from 'yaml';
import { CHANGES, dirs, FRESH, install, KEEP, RUNNING } from './install-stub.mjs';

const SERVICES = ['csms', 'portal', 'api', 'ocpp', 'ocpi'];
const NAMES = SERVICES.map((s) => `${s}.charging.example.com`);
const ENTER = ['', '', '', '', ''];

/** The TLS Secret of the stub cluster: a real certificate for these names. */
function secret(names, { days = 30, otherKey = false, name = 'web', ca = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'cert-'));
  dirs.push(dir);
  const file = (f) => join(dir, f);
  writeFileSync(file('ext'), `subjectAltName=${names.map((n) => `DNS:${n}`).join(',')}\n`);
  const openssl = (...args) => assert.equal(spawnSync('openssl', args, { encoding: 'utf8' }).status, 0, args.join(' '));
  openssl('req', '-newkey', 'rsa:2048', '-nodes', '-keyout', file('key'), '-out', file('csr'), '-subj', '/CN=x');
  if (ca) openssl('req', '-x509', '-sha256', '-newkey', 'rsa:2048', '-nodes', '-keyout', file('ca.key'), '-out', file('ca.crt'), '-subj', '/CN=Test CA', '-days', '30');
  const signer = ca ? ['-CA', file('ca.crt'), '-CAkey', file('ca.key'), '-CAcreateserial'] : ['-signkey', file('key')];
  openssl('x509', '-req', '-sha256', '-in', file('csr'), ...signer, '-extfile', file('ext'), '-days', `${days}`, '-out', file('crt'));
  if (otherKey) openssl('genrsa', '-out', file('key'), '2048');
  const base64 = (f) => readFileSync(file(f)).toString('base64');
  return { STUB_TLS_SECRET: name, STUB_TLS_CRT: base64('crt'), STUB_TLS_KEY: base64('key') };
}
const EXACT = secret(NAMES);
const OWN = { DOMAIN: 'charging.example.com', TLS_SECRET: 'web', ...EXACT };
const ISSUER = { DOMAIN: 'charging.example.com', TLS_ISSUER: 'letsencrypt' };

const values = (run) => parse(readFileSync(join(run.files, 'domain.yaml'), 'utf8'));
// The values that the release has after the run.
const installed = (run) => JSON.parse(run.cluster.values);
const done = (run) => {
  assert.equal(run.status, 0, run.stdout + run.stderr);
  return run;
};
const stops = (run, message) => {
  assert.equal(run.status, 1, run.stdout + run.stderr);
  assert.match(run.stdout, message);
  assert.doesNotMatch(run.calls, CHANGES);
  assert.doesNotMatch(run.calls, /helm upgrade|kubectl delete/);
};

const OLD = { ...RUNNING, values: JSON.stringify({ old: true, api: { env: { cookieDomain: '.evtivity.local' } } }) };
const PAGE = {
  old: true,
  api: { env: { cookieDomain: '.example.com' } },
  gatewayAPI: {
    gateway: { listeners: [{ name: 'http', hostname: '*.example.com', port: 80, protocol: 'HTTP' }] },
    routes: SERVICES.map((s) => ({ host: `${s}.example.com`, rules: [{ path: '/', service: s }] })),
  },
};
const withValues = (user) => ({ ...RUNNING, values: JSON.stringify(user) });
const SERVES_HTTPS = withValues({
  api: { env: { cookieDomain: '', trustProxy: '10.244.0.0/16' } },
  ocpp: { env: { trustedProxyCidrs: '10.244.0.0/16' } },
  gatewayAPI: { domain: 'charging.example.com', tls: { secretName: 'web' }, ocppHttpHosts: ['ocpp.charging.example.com', 'ocpp.evtivity.local'] },
});

test('Enter keeps evtivity.local over HTTP, with cookies on one host', () => {
  const run = done(install(['', '', '', '', '', ''], { DOMAIN: undefined }));
  assert.match(run.stdout + run.stderr, /Dashboard: http:\/\/csms\.evtivity\.local/);
  assert.doesNotMatch(run.stdout, /DNS records|Checking HTTPS/);
  assert.deepEqual(values(run), {
    api: { env: { cookieDomain: '', trustProxy: '' } },
    ocpp: { env: { trustedProxyCidrs: '' } },
    gatewayAPI: { domain: 'evtivity.local', hosts: { csms: '', portal: '', api: '', ocpp: '', ocpi: '' }, tls: { secretName: '', ocppSecretName: '' }, ocppHttpHosts: [] },
  });
});

test('a private name needs no certificate, a name that only contains the word does', () => {
  for (const name of ['charging.local', 'depot.test', 'ev.corp.internal']) {
    const run = done(install(ENTER, { DOMAIN: name }));
    assert.equal(values(run).gatewayAPI.domain, name);
    assert.equal(values(run).gatewayAPI.tls.secretName, '');
  }
  for (const name of ['local.example.com', 'test.example.com', 'mylocal']) {
    const run = install(ENTER, { DOMAIN: name, ...KEEP, DOMAIN: name }, OLD);
    stops(run, name === 'mylocal' ? /is not a host name/ : /needs a certificate/);
  }
  assert.equal(values(done(install(ENTER, { DOMAIN: 'charging.local', TLS_SECRET: 'web', ...secret(SERVICES.map((s) => `${s}.charging.local`)) }))).gatewayAPI.tls.secretName, 'web');
});

test('stops for an own domain without a certificate and names both ways', () => {
  const run = install(ENTER, { DOMAIN: 'charging.example.com' });
  stops(run, /TLS Secret evtivity-web-tls does not exist/);
  for (const hint of [/kubectl create namespace evtivity/, /kubectl create secret tls evtivity-web-tls/, /TLS_ISSUER=</, new RegExp(NAMES.join(', '))]) assert.match(run.stdout, hint);
  const insecure = done(install(ENTER, { DOMAIN: 'charging.example.com', ALLOW_INSECURE_HTTP: 'true' }));
  assert.equal(values(insecure).gatewayAPI.tls.secretName, '');
  for (const name of ['https://example.com', 'example', 'a..b', '10.0.0.5', 'example.com/x']) stops(install(ENTER, { DOMAIN: name }), /is not a host name/);
});

test('asks for the domain and the certificate', () => {
  // Gateway, domain, kind of certificate, name of the Secret, then the databases and the monitoring.
  const own = done(install(['', 'Charging.Example.com', '', 'web', '', '', '', ''], { DOMAIN: undefined, ...EXACT }));
  assert.equal(values(own).gatewayAPI.tls.secretName, 'web');
  assert.equal(values(own).gatewayAPI.domain, 'charging.example.com');
  const issued = done(install(['', 'charging.example.com', '2', 'letsencrypt', '', '', '', '', ''], { DOMAIN: undefined, STUB_PENDING: '1' }));
  assert.match(issued.calls, /issuerRef: \{ name: "letsencrypt", kind: ClusterIssuer \}/);
});

test('serves HTTPS and trusts the range of the pods', () => {
  const run = done(install(ENTER, { ...OWN, STUB_ADDRESS: '203.0.113.10', STUB_TLS_ADDRESS: '203.0.113.11', STUB_TLS_SECRET: 'web' }));
  assert.deepEqual(values(run), {
    api: { env: { cookieDomain: '', trustProxy: '10.244.0.0/16' } },
    ocpp: { env: { trustedProxyCidrs: '10.244.0.0/16' } },
    gatewayAPI: {
      domain: 'charging.example.com', hosts: { csms: '', portal: '', api: '', ocpp: '', ocpi: '' },
      tls: { secretName: 'web', ocppSecretName: '' }, ocppHttpHosts: ['ocpp.charging.example.com'],
    },
  });
  assert.match(run.stdout, /OCPP TLS certificate names: DNS:ocpp-tls\.charging\.example\.com,DNS:ocpp\.charging\.example\.com,/);
  assert.match(run.stdout, /wss:\/\/ocpp\.charging\.example\.com\/<stationId> \(recommended\)/);
  assert.match(run.stdout, /password of a station on ws:\/\/ travels readable[\s\S]*OCPP_HTTP_HOSTS=none/);
  assert.match(run.stdout, /HTTPS works/);
  assert.equal(run.stderr, '');
  for (const name of NAMES) assert.match(run.stdout, new RegExp(`${name} +A +203\\.0\\.113\\.10\n`));
  assert.doesNotMatch(run.stdout, /WARNING/);
  const none = done(install(ENTER, { ...OWN, OCPP_HTTP_HOSTS: 'none' }));
  assert.deepEqual(values(none).gatewayAPI.ocppHttpHosts, []);
  assert.doesNotMatch(none.stdout, /ws:\/\/ocpp/);
});

test('says CNAME, AAAA or how to look, whatever address the gateway has', () => {
  const lines = (address) => done(install(ENTER, { ...OWN, STUB_ADDRESS: address })).stdout;
  assert.match(lines('a1.elb.amazonaws.com'), /csms\.charging\.example\.com +CNAME a1\.elb\.amazonaws\.com/);
  assert.match(lines('2001:db8::1'), /csms\.charging\.example\.com +AAAA +2001:db8::1/);
  for (const none of ['', 'evtivity-istio.evtivity.svc.cluster.local']) assert.match(lines(none), /no address yet[\s\S]*kubectl get gateway evtivity/);
});

test('stops before any change when the gateway could not present the certificate', () => {
  const run = (certificate) => install(ENTER, { ...OWN, ...certificate });
  stops(run({ STUB_TLS_CRT: '', STUB_TLS_KEY: '' }), /TLS Secret web does not exist/);
  stops(run({ STUB_TLS_CRT: Buffer.from('nonsense').toString('base64') }), /holds no certificate/);
  stops(run(secret(NAMES, { otherKey: true })), /do not belong together/);
  for (const days of [0, 1]) stops(run(secret(NAMES, { days })), /expired or expires within a day/);
  stops(run(secret(NAMES.slice(0, 4))), /does not name ocpi\.charging\.example\.com\./);
  stops(run(secret(['charging.example.com', '*.example.com'])), /does not name csms\.charging\.example\.com, portal/);
});

test('warns about a wildcard for stations, unless they get their own certificate', () => {
  const wildcard = secret(['*.charging.example.com']);
  assert.match(done(install(ENTER, { ...OWN, ...wildcard })).stdout, /only by a wildcard, which charging stations reject[\s\S]*OCPP_CERT_SECRET/);
  const own = done(install(ENTER, { ...OWN, OCPP_CERT_SECRET: 'web' }));
  assert.equal(values(own).gatewayAPI.tls.ocppSecretName, 'web');
  stops(install(ENTER, { ...OWN, OCPP_CERT_SECRET: 'other' }), /TLS Secret other does not exist/);
  stops(install(ENTER, { DOMAIN: 'charging.local', OCPP_CERT_SECRET: 'web' }), /needs a certificate for the other addresses/);
});

test('asks cert-manager for every host by its name', () => {
  const run = done(install(ENTER, { ...ISSUER, STUB_PENDING: '1' }));
  const request = parse(/apiVersion: cert-manager\.io\/v1[\s\S]*?issuerRef: .*\n/.exec(run.calls)[0]);
  assert.deepEqual(request.spec.dnsNames.slice().sort(), NAMES.slice().sort());
  assert.equal(request.spec.commonName, 'ocpp.charging.example.com');
  assert.equal(request.spec.secretName, values(run).gatewayAPI.tls.secretName);
  assert.match(run.stdout, /HTTPS does not work yet: cert-manager has not issued the certificate\. Port 80 only redirects/);
  // The namespace first, then the request, then the release.
  assert.ok(run.calls.indexOf('create namespace') < run.calls.indexOf('kind: Certificate'));
  assert.ok(run.calls.indexOf('kind: Certificate') < run.calls.indexOf('--set fullnameOverride'));
  // The common name holds 64 characters.
  const long = done(install(ENTER, { ...ISSUER, STUB_PENDING: '1', OCPP_HOST: `${'a'.repeat(50)}.charging.example.com` }));
  assert.doesNotMatch(long.calls, /commonName: "a/);

  stops(install(ENTER, { ...ISSUER, STUB_CERT_MANAGER: '' }), /cert-manager is not installed/);
  stops(install(ENTER, { ...ISSUER, TLS_ISSUER: 'other' }), /no ClusterIssuer with the name other/);
  stops(install(ENTER, { ...ISSUER, TLS_ISSUER_KIND: 'Vault' }), /TLS_ISSUER_KIND=Vault is not valid/);
  stops(install(ENTER, { ...ISSUER, TLS_SECRET: 'web' }), /not both/);
});

test('a running install changes only once the certificate is there', () => {
  for (const [answers, env] of [[[], KEEP], [ENTER, {}]]) {
    const run = install(answers, { ...env, ...ISSUER, STUB_PENDING: '1' }, OLD);
    assert.equal(run.status, 1);
    assert.match(run.stdout, /not issued the certificate within 3 minutes[\s\S]*was not changed/);
    assert.doesNotMatch(run.calls, /helm (upgrade|install)|create secret/);
  }
  // Issued, but for other names than asked.
  // Each set of host names has its own Secret, so the one in use stays until then.
  const name = `evtivity-web-tls-${spawnSync('cksum', { input: NAMES.join(), encoding: 'utf8' }).stdout.split(' ')[0]}`;
  const wrong = install([], { ...KEEP, ...ISSUER, ...secret(NAMES.slice(1), { name }) }, OLD);
  assert.match(wrong.calls, new RegExp(`name: ${name}\n`));
  assert.equal(wrong.status, 1);
  assert.match(wrong.stdout, /does not name csms\.charging\.example\.com/);
  assert.doesNotMatch(wrong.calls, /helm upgrade/);
  const good = done(install([], { ...KEEP, ...ISSUER, ...secret(NAMES, { name }) }, OLD));
  assert.equal(values(good).gatewayAPI.tls.secretName, name);
});

test('finds the range of the pods, or asks', () => {
  const range = (env, answers = ENTER) => values(done(install(answers, { ...OWN, ...env }))).api.env.trustProxy;
  assert.equal(range({ STUB_POD_SUBNET: '10.42.0.0/16', STUB_DNS_POD: '10.42.0.9' }), '10.42.0.0/16');
  assert.equal(range({ STUB_POD_SUBNET: '', STUB_DNS_POD: '10.42.3.9', STUB_NODE: 'v1.35.1+k3s1' }), '10.42.0.0/16');
  assert.equal(range({ GATEWAY_POD_RANGE: '192.168.0.0/16,10.9.0.7' }), '192.168.0.0/16,10.9.0.7');
  // A range that does not hold a running pod is not the one in use.
  const asked = ['', '172.20.0.0/16', '', '', '', ''];
  assert.equal(range({ STUB_DNS_POD: '172.20.4.4' }, asked), '172.20.0.0/16');
  assert.equal(range({ STUB_POD_SUBNET: '', STUB_DNS_POD: '' }, asked), '172.20.0.0/16');
  stops(install(ENTER, { ...OWN, STUB_DNS_POD: '172.20.4.4' }), /GATEWAY_POD_RANGE/);
  stops(install(ENTER, { ...OWN, TLS_SECRET: 'my secret' }), /must be the name of a Kubernetes object/);
  for (const typo of ['10.244.0.0/xx', '10.244.0.0/99', '10.244.0/16', '10.244.0.0/']) {
    stops(install(ENTER, { ...OWN, GATEWAY_POD_RANGE: typo }), /GATEWAY_POD_RANGE=\S+ must be address ranges/);
  }
  for (const wide of ['0.0.0.0/0', '10.0.0.0/8,::/0', '0.0.0.0/1', '::ffff:0:0/96', 'everyone']) {
    stops(install(ENTER, { ...OWN, GATEWAY_POD_RANGE: wide }), /too wide|must be address ranges/);
  }
});

test('moves an install from evtivity.local and keeps its stations', () => {
  const run = done(install([], { ...KEEP, ...OWN }, OLD));
  const upgrade = run.calls.split('\n').filter((l) => l.startsWith('helm upgrade'));
  assert.equal(upgrade.length, 1);
  assert.match(upgrade[0], /--reset-then-reuse-values -f \S+domain\.yaml --wait/);
  const now = values(run);
  assert.equal(now.api.env.cookieDomain, '');
  assert.deepEqual(now.gatewayAPI.ocppHttpHosts, ['ocpp.charging.example.com', 'ocpp.evtivity.local']);
  assert.equal(now.gatewayAPI.routes, undefined);
  assert.match(run.stdout, /Everyone signs in again[\s\S]*ws:\/\/ocpp\.evtivity\.local still works/);
  assert.doesNotMatch(run.calls, /(create|delete) secret/);
  // The same through all questions.
  const full = done(install(ENTER, OWN, OLD));
  assert.deepEqual(values(full), now);
  assert.match(full.stdout, /ws:\/\/ocpp\.evtivity\.local still works/);
  assert.doesNotMatch(full.calls, /(create|delete) secret (generic )?evtivity-ocpp-tls/);

  // The next run turns ws:// off, and the one after it keeps that.
  const off = done(install([], { ...KEEP, OCPP_HTTP_HOSTS: 'none', ...EXACT }, run.cluster));
  assert.deepEqual(values(off).gatewayAPI.ocppHttpHosts, []);
  assert.deepEqual(installed(done(install([], { ...KEEP, ...EXACT }, off.cluster))).gatewayAPI.ocppHttpHosts, []);
  assert.deepEqual(values(done(install([...ENTER, ''], { DOMAIN: undefined, ...EXACT }, off.cluster))).gatewayAPI.ocppHttpHosts, []);
});

test('a second run changes nothing about the domain', () => {
  const first = done(install(ENTER, { ...OWN, OCPP_HOST: 'stations.charging.example.com', ...secret([...NAMES, 'stations.charging.example.com']) }, { ...FRESH, values: '{}' }));
  const cluster = { ...RUNNING, values: first.cluster.values };
  for (const [answers, env] of [[[], KEEP], [['', '', '', '', '', ''], { DOMAIN: undefined }]]) {
    const again = done(install(answers, { ...env, ...secret([...NAMES, 'stations.charging.example.com']) }, cluster));
    assert.deepEqual(installed(again), installed(first));
    // An upgrade that nobody asked to change anything writes nothing.
    if (env === KEEP) assert.doesNotMatch(again.calls, /domain\.yaml/);
    assert.match(again.stdout, /HTTPS works/);
    assert.doesNotMatch(again.stdout, /host names changed/);
  }
});

test('never goes from HTTPS back to HTTP', () => {
  for (const env of [{}, { ALLOW_INSECURE_HTTP: 'true' }, { DOMAIN: 'evtivity.local', ALLOW_INSECURE_HTTP: 'true' }]) {
    // The certificate stays in use, so it must name the hosts.
    const run = install(ENTER, { DOMAIN: 'charging.example.com', ...EXACT, ...env }, SERVES_HTTPS);
    if (env.DOMAIN) stops(run, /does not name csms\.evtivity\.local/);
    else assert.equal(values(done(run)).gatewayAPI.tls.secretName, 'web');
    // HTTPS added to the running Gateway by hand: its certificate is in no value.
    for (const [answers, keep] of [[ENTER, {}], [[], { KEEP_SETTINGS: 'true' }]]) {
      stops(install(answers, { DOMAIN: 'charging.example.com', ...env, ...keep, STUB_PROTOCOLS: 'HTTP HTTPS' }, OLD), /never goes back to HTTP/);
    }
  }
});

test('a run after a failed upgrade keeps the domain', () => {
  const failed = install([], { ...KEEP, ...OWN, STUB_FAIL_LATE: 'reset-then-reuse' }, OLD);
  assert.notEqual(failed.status, 0);
  // Helm would take the values of the revision before it.
  const next = done(install([], { ...KEEP, ...EXACT }, failed.cluster));
  assert.deepEqual(installed(next), installed(failed));
  // The same with lists written by hand in the last good revision, whether asked again or not.
  const names = { DOMAIN: 'charging.example.com', TLS_SECRET: 'web', ...EXACT };
  const page = install([], { ...KEEP, ...names, STUB_FAIL_LATE: 'reset-then-reuse' }, withValues(PAGE));
  assert.notEqual(page.status, 0);
  assert.match(page.cluster.good, /"host":"csms\.example\.com"/);
  for (const env of [EXACT, names]) {
    const retry = done(install([], { ...KEEP, ...env }, page.cluster));
    assert.deepEqual(installed(retry), installed(page));
    assert.deepEqual(installed(retry).gatewayAPI.gateway.listeners, []);
    assert.equal(retry.cluster.good, 'none');
  }
  // The same for a first install.
  const first = install(ENTER, { ...OWN, STUB_FAIL_LATE: '--install evtivity ' }, { ...FRESH, values: '{}' });
  assert.notEqual(first.status, 0);
  const again = done(install(['', '', '', '', '', ''], { DOMAIN: undefined, ...EXACT }, { ...first.cluster, history: 'failed' }));
  assert.deepEqual(values(again), values(first));
});

test('replaces the lists of the documentation page, and stops for any other', () => {
  const env = { DOMAIN: 'example.com', TLS_SECRET: 'web', ...secret(SERVICES.map((s) => `${s}.example.com`)) };
  const moved = done(install([], { ...KEEP, ...env }, withValues(PAGE)));
  const now = values(moved).gatewayAPI;
  assert.deepEqual(now.gateway.listeners, []);
  assert.deepEqual(now.routes, parse(readFileSync(new URL('../values.yaml', import.meta.url), 'utf8')).gatewayAPI.routes);
  // The hosts stay, so the shared cookies stay.
  assert.equal(values(moved).api.env.cookieDomain, '.example.com');
  assert.match(moved.stdout, /WARNING: every web address under example\.com receives the sign-in cookies/);
  assert.doesNotMatch(moved.stdout, /host names changed/);

  // The certificate of an HTTPS listener is the default.
  const https = structuredClone(PAGE);
  https.gatewayAPI.gateway.listeners.push({ name: 'https', hostname: '*.example.com', port: 443, protocol: 'HTTPS', tls: { certificateRefs: [{ name: 'web' }] } });
  https.api.env.trustProxy = '10.244.0.0/16';
  const full = done(install(['', '', '', '', '', ''], { ...env, TLS_SECRET: undefined, DOMAIN: undefined }, withValues(https)));
  assert.equal(values(full).gatewayAPI.tls.secretName, 'web');
  assert.equal(values(full).gatewayAPI.domain, 'example.com');
  https.gatewayAPI.gateway.listeners.shift();
  assert.deepEqual(values(done(install([], { ...KEEP, ...env }, withValues(https)))).gatewayAPI.ocppHttpHosts, []);

  const extra = structuredClone(PAGE);
  extra.gatewayAPI.routes.push({ host: 'status.example.com', rules: [{ path: '/', service: 'csms' }] });
  for (const [answers, keep] of [[ENTER, {}], [[], KEEP]]) stops(install(answers, { ...keep, ...env }, withValues(extra)), /entries of your own:[\s\S]*status\.example\.com/);
  const tcp = structuredClone(PAGE);
  tcp.gatewayAPI.gateway.listeners.push({ name: 'alt', port: 8080, protocol: 'HTTP' });
  stops(install([], { ...KEEP, ...env }, withValues(tcp)), /entries of your own/);
  // Routes that follow the domain stay where they are, with the extra one.
  const short = structuredClone(extra);
  short.gatewayAPI.routes.forEach((r) => (r.host = SERVICES.find((s) => r.host === `${s}.example.com`) ?? r.host));
  delete short.gatewayAPI.gateway;
  const follows = done(install([], { ...KEEP, ...env }, withValues(short)));
  assert.equal(values(follows).gatewayAPI.routes, undefined);
  assert.match(follows.cluster.values, /status\.example\.com/);
  stops(install(ENTER, env, withValues(short)), /entries of your own/);
});

test('an upgrade with Enter leaves a listener added after the install', () => {
  const first = done(install(ENTER, { DOMAIN: 'charging.local' }, { ...FRESH, values: '{}' }));
  const own = installed(first);
  own.gatewayAPI.gateway = { listeners: [{ name: 'http', port: 80, protocol: 'HTTP' }, { name: 'alt', port: 8080, protocol: 'HTTP' }] };
  own.gatewayAPI.routes = PAGE.gatewayAPI.routes;
  const run = done(install([''], { ...KEEP, KEEP_SETTINGS: undefined }, withValues(own)));
  assert.deepEqual(installed(run), own);
});

test('a full run after a move is no loss of routes', () => {
  const env = { DOMAIN: 'example.com', TLS_SECRET: 'web', ...secret(SERVICES.map((s) => `${s}.example.com`)) };
  const moved = done(install([], { ...KEEP, ...env }, withValues(PAGE)));
  done(install(ENTER, env, moved.cluster));
  // A changed rule in one of the five is the operator's.
  const changed = installed(moved);
  changed.gatewayAPI.routes[0].rules[1].path = '/depot';
  stops(install(ENTER, env, withValues(changed)), /entries of your own/);
  assert.deepEqual(installed(done(install([], { ...KEEP, ...env }, withValues(changed)))).gatewayAPI.routes, changed.gatewayAPI.routes);
});

test('an upgrade leaves lists written by hand and only warns about them', () => {
  const https = structuredClone(PAGE);
  https.gatewayAPI.gateway.listeners.push({ name: 'https', hostname: '*.example.com', port: 443, protocol: 'HTTPS', tls: { certificateRefs: [{ name: 'web' }] } });
  const run = (env) => done(install([], { ...KEEP, ...secret(SERVICES.map((s) => `${s}.example.com`)), ...env }, withValues(https)));
  assert.doesNotMatch(run({}).calls, /domain\.yaml/);
  assert.match(run({}).stdout, /HTTPS works/);
  assert.match(run({ STUB_SECURE: '' }).stdout, /WARNING: the API does not trust the gateway[\s\S]*written by hand/);
  assert.doesNotMatch(done(install([], KEEP, OLD)).calls, /domain\.yaml|port-forward/);
  assert.match(done(install([], KEEP, OLD)).stdout, /web addresses end in evtivity\.local/);
});

test('fails with the reason when HTTPS does not work after the install', () => {
  const run = (env) => {
    const result = install(ENTER, { ...OWN, ...env });
    assert.equal(result.status, 1, result.stdout);
    assert.match(result.calls, /fullnameOverride/);
    return result.stdout;
  };
  assert.match(run({ STUB_SECURE: '', STUB_GATEWAY_POD: '10.244.3.3' }), /does not trust the gateway: its pods have the address 10\.244\.3\.3, the trusted range is 10\.244\.0\.0\/16/);
  assert.match(run({ STUB_NO_API: '1' }), /does not reach the API \(answer: HTTP\/1\.1 503/);
  assert.match(run({ STUB_HTTP: '200 ' }), /does not redirect to HTTPS \(answer: 200/);
  assert.match(run({ STUB_PRESENTED: secret(NAMES).STUB_TLS_CRT }), /does not present the certificate of the Secret web/);
  // The host of the stations counts as the dashboard does.
  const other = { STUB_PRESENTED_OCPP: secret(NAMES).STUB_TLS_CRT };
  assert.match(run(other), /does not present the certificate of the Secret web for ocpp\.charging/);
  // The installed certificate ran out: an upgrade says so instead of "HTTPS works".
  const expired = install([], { ...KEEP, ...secret(NAMES, { days: 0 }) }, SERVES_HTTPS);
  assert.equal(expired.status, 1);
  assert.match(expired.stdout, /certificate for csms\.charging\.example\.com has expired/);
});

test('warns when the intermediate certificate is missing', () => {
  const issued = secret(NAMES, { ca: true });
  assert.match(done(install(ENTER, { ...OWN, ...issued })).stdout, /holds only one certificate, issued by .*Test CA[\s\S]*fullchain\.pem/);
  const chain = Buffer.concat([Buffer.from(issued.STUB_TLS_CRT, 'base64'), Buffer.from(EXACT.STUB_TLS_CRT, 'base64')]).toString('base64');
  assert.doesNotMatch(done(install(ENTER, { ...OWN, ...issued, STUB_TLS_CRT: chain })).stdout, /holds only one/);
  assert.doesNotMatch(done(install(ENTER, OWN)).stdout, /holds only one/);
});

test('keeps the address of the clients at a new Istio gateway, and names the setting for an installed one', () => {
  assert.match(done(install(ENTER, OWN)).release, /istio\.externalTrafficPolicy=Local /);
  assert.match(done(install(['2', '', '', '', ''])).release, /istio\.externalTrafficPolicy= /);
  const cluster = { STUB_POLICY: 'Cluster' };
  const upgrade = done(install([], { ...KEEP, ...EXACT, ...cluster }, SERVES_HTTPS));
  assert.match(upgrade.stdout, /hides the address of the clients[\s\S]*--set istio\.externalTrafficPolicy=Local/);
  assert.doesNotMatch(upgrade.calls, /externalTrafficPolicy=Local/);
  assert.match(done(install(ENTER, { ...OWN, ...cluster }, OLD)).release, /istio\.externalTrafficPolicy= /);
  // Without a trusted range the API believes nobody, so there is nothing to say.
  assert.doesNotMatch(done(install([], { ...KEEP, ...cluster }, OLD)).stdout, /hides the address/);
  assert.doesNotMatch(done(install([], { ...KEEP, ...EXACT, STUB_POLICY: 'Local' }, SERVES_HTTPS)).stdout, /hides the address/);
  // A failed check does not hide it.
  const failed = install([], { ...KEEP, ...EXACT, ...cluster, STUB_NO_API: '1' }, SERVES_HTTPS);
  assert.match(failed.stdout, /hides the address of the clients[\s\S]*does not reach the API/);
  // From Envoy Gateway to Istio the gateway is a new one.
  const envoy = withValues({ ...JSON.parse(SERVES_HTTPS.values), gatewayAPI: { ...JSON.parse(SERVES_HTTPS.values).gatewayAPI, gateway: { gatewayClassName: 'eg' } } });
  assert.match(done(install(ENTER, OWN, envoy)).release, /istio\.externalTrafficPolicy=Local /);
  // What the operator turned on stays in a full run.
  const local = withValues({ ...JSON.parse(SERVES_HTTPS.values), istio: { externalTrafficPolicy: 'Local' } });
  assert.match(done(install(ENTER, { ...OWN, ...cluster }, local)).release, /istio\.externalTrafficPolicy=Local /);
});

test('corrects a trusted range that no longer holds the gateway', () => {
  const env = { ...KEEP, ...EXACT, STUB_GATEWAY_POD: '10.42.0.8', STUB_POD_SUBNET: '10.42.0.0/16' };
  const run = done(install([], env, SERVES_HTTPS));
  assert.match(run.stdout, /10\.42\.0\.0\/16 instead of 10\.244\.0\.0\/16/);
  assert.equal(values(run).ocpp.env.trustedProxyCidrs, '10.42.0.0/16');
  // A range of the operator that holds the gateway stays.
  const own = { ...SERVES_HTTPS, values: SERVES_HTTPS.values.replaceAll('10.244.0.0/16', '10.42.0.0/24') };
  const kept = done(install([], env, own));
  assert.equal(installed(kept).api.env.trustProxy, '10.42.0.0/24');
  // The range of the OCPP server counts on its own, also in a run that changes the domain.
  const ocpp = withValues({ ...JSON.parse(SERVES_HTTPS.values), ocpp: { env: { trustedProxyCidrs: '10.244.0.0/16,192.0.2.7' } } });
  const pod = { ...KEEP, ...EXACT, STUB_GATEWAY_POD: '10.244.3.3' };
  for (const change of [{}, { OCPP_HTTP_HOSTS: 'none' }]) {
    assert.equal(installed(done(install([], { ...pod, ...change }, ocpp))).ocpp.env.trustedProxyCidrs, '10.244.0.0/16,192.0.2.7');
  }
  assert.equal(installed(done(install([], env, ocpp))).ocpp.env.trustedProxyCidrs, '10.42.0.0/16');
});

test('keeps shared cookies only while they reach the pages', () => {
  const cookies = (env, cluster) => values(done(install(ENTER, env, cluster))).api.env.cookieDomain;
  assert.equal(cookies({}, OLD), '.evtivity.local');
  assert.equal(cookies(OWN, OLD), '');
  // From example.com to charging.example.com the old cookies still arrive.
  const below = done(install([], { ...KEEP, ...OWN }, withValues(PAGE)));
  assert.equal(installed(below).api.env.cookieDomain, '.example.com');
  assert.doesNotMatch(below.stdout, /signs in again/);
  assert.equal(cookies({ ...OWN, COOKIE_DOMAIN: '.charging.example.com' }, OLD), '.charging.example.com');
  stops(install(ENTER, { ...OWN, COOKIE_DOMAIN: '.other.example.com' }), /does not contain csms\.charging\.example\.com/);
});

test('warns about images that a page with HTTPS cannot show', () => {
  const stored = (imgSrc) => withValues({ ...JSON.parse(OLD.values), storage: { imgSrc } });
  const out = (imgSrc) => done(install([], { ...KEEP, ...OWN }, stored(imgSrc))).stdout;
  assert.match(out('https://s3.example.com http://minio.local:9000'), /WARNING: storage\.imgSrc holds an http/);
  assert.doesNotMatch(out('https://s3.example.com'), /WARNING/);
});

test('refuses host names that collide', () => {
  stops(install(ENTER, { ...OWN, CSMS_HOST: 'api.charging.example.com' }), /two addresses have the name api\.charging/);
  stops(install(ENTER, { ...OWN, OCPP_HTTP_HOSTS: 'csms.charging.example.com' }), /not an address for stations/);
  stops(install(ENTER, { OCPP_HTTP_HOSTS: 'none' }), /needs a certificate/);
});

test('a Gateway of the user decides its domain itself', () => {
  const shared = withValues({ api: { env: { trustProxy: '10.0.0.0/16' } }, gatewayAPI: { gateway: { create: false } } });
  stops(install([], { ...KEEP, ...OWN }, shared), /Gateway of your own/);
  assert.doesNotMatch(done(install([], KEEP, shared)).calls, /domain\.yaml|port-forward/);
});

test('stops before a new Envoy Gateway that the cluster is too old for', () => {
  const run = (env) => install(['2', '', '', '', ''], env);
  stops(run({ STUB_KUBERNETES: '33' }), /Envoy Gateway 1\.10\.1 needs Kubernetes 1\.34 or later and this cluster has 1\.33: .*set ENVOY_GATEWAY_VERSION=1\.9\.5\./);
  stops(run({ STUB_KUBERNETES: '31+' }), /has 1\.31: .*ENVOY_GATEWAY_VERSION=1\.6\.7\./);
  assert.match(done(run({ STUB_KUBERNETES: '31', ENVOY_GATEWAY_VERSION: '1.6.7' })).calls, /gateway-helm --version v1\.6\.7 /);
  done(run({ STUB_KUBERNETES: '34' }));
  // An installed one stays whatever the cluster is, and Istio does not ask.
  done(run({ STUB_KUBERNETES: '31', STUB_RELEASES: 'eg x 1 deployed gateway-helm-v1.3.2 v1.3.2' }));
  done(install(ENTER, { STUB_KUBERNETES: '31' }));
});

test('installs Envoy Gateway 1.10.1 and leaves an older one alone', () => {
  assert.match(done(install(['2', '', '', '', ''])).calls, /helm install eg \S+gateway-helm --version v1\.10\.1 /);
  const old = done(install(['2', '', '', '', ''], { STUB_RELEASES: 'eg envoy-gateway-system 1 deployed gateway-helm-v1.3.2 v1.3.2' }));
  assert.doesNotMatch(old.calls, /helm install eg /);
  assert.match(old.stdout, /NOTE: Envoy Gateway 1\.3\.2 is installed and gets no more fixes/);
  assert.match(done(install([], { ...KEEP, STUB_RELEASES: 'eg x 1 deployed gateway-helm-v1.3.2 v1.3.2' }, RUNNING)).stdout, /1\.3\.2 is installed/);
  assert.doesNotMatch(done(install([], { ...KEEP, STUB_RELEASES: 'eg x 1 deployed gateway-helm-v1.10.1 v1.10.1' }, RUNNING)).stdout, /NOTE/);
});
