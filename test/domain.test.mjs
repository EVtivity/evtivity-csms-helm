// The host names, listeners and routes of the chart: gatewayAPI.domain, hosts, tls and ocppHttpHosts,
// all through the helper evtivity-csms.addresses.
import assert from 'node:assert/strict';
import { cpSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { chart, ofKind, refused, render } from './render.mjs';

const OCPI = { 'ocpi.enabled': true, 'ocpiSim.enabled': true, 'ocpiCpoSim.enabled': true };
const PROXY = { 'api.env.trustProxy': '10.244.0.0/16', 'ocpp.env.trustedProxyCidrs': '10.244.0.0/16' };
const DOMAIN = { ...OCPI, 'gatewayAPI.domain': 'charging.example.com' };
const HTTPS = { ...DOMAIN, ...PROXY, 'gatewayAPI.tls.secretName': 'web' };
const json = (path, value) => ['--set-json', `${path}=${JSON.stringify(value)}`];
// The lists that the documentation shows for an own domain without the script, up to 0.1.56.
const PAGE_ROUTES = ['csms', 'portal', 'api', 'ocpp', 'ocpi'].map((s) => ({ host: `${s}.example.com`, rules: [{ path: '/', service: s }] }));
const PAGE_LISTENERS = [
  { name: 'http', hostname: '*.example.com', port: 80, protocol: 'HTTP' },
  { name: 'https', hostname: '*.example.com', port: 443, protocol: 'HTTPS', tls: { certificateRefs: [{ name: 'example-com-tls' }] } },
];

const dirs = [];
after(() => dirs.forEach((dir) => rmSync(dir, { recursive: true, force: true })));

/** "listener[/host name] protocol:port certificate" of the Gateway. */
const listeners = (docs) =>
  ofKind(docs, 'Gateway')[0].spec.listeners.map((l) =>
    [`${l.name}${l.hostname ? `/${l.hostname}` : ''}`, `${l.protocol}:${l.port}`, l.tls?.certificateRefs[0].name].filter(Boolean).join(' '),
  );
/** "listener host /path>service ..." of every HTTPRoute. */
const routes = (docs) =>
  ofKind(docs, 'HTTPRoute').map(({ spec }) =>
    [
      spec.parentRefs[0].sectionName ?? '-',
      (spec.hostnames ?? ['every host']).join(','),
      ...spec.rules.map((r) => (r.filters ? `redirect ${r.filters[0].requestRedirect.scheme} ${r.filters[0].requestRedirect.statusCode}` : `${r.matches[0].path.value}>${r.backendRefs[0].name.replace(/^t-/, '')}`)),
    ].join(' '),
  );
const config = (docs) => docs.find((d) => d.kind === 'ConfigMap' && d.data?.CORS_ORIGIN).data;
const runtime = (docs, app) =>
  JSON.parse(/__RUNTIME_CONFIG__=(\{.*?\});/.exec(docs.find((d) => d.metadata.name === `t-${app}-nginx`).data['default.conf'])[1]);
const pod = (docs, name) => ofKind(docs, 'Deployment').find((d) => d.metadata.name === `t-${name}`).spec.template;

test('serves evtivity.local over HTTP by default', () => {
  const docs = render(OCPI);
  assert.deepEqual(listeners(docs), ['http/*.evtivity.local HTTP:80']);
  assert.deepEqual(routes(docs), [
    '- csms.evtivity.local /v1>api /vdv463>api />csms',
    '- ocpp.evtivity.local />ocpp',
    '- portal.evtivity.local /v1>api />portal',
    '- api.evtivity.local />api',
    '- ocpi.evtivity.local />ocpi',
  ]);
  const env = config(docs);
  assert.equal(env.CORS_ORIGIN, 'http://csms.evtivity.local,http://portal.evtivity.local');
  assert.equal(env.PORTAL_URL, 'http://portal.evtivity.local');
  assert.equal(env.CSMS_URL, 'http://csms.evtivity.local');
  assert.equal(env.OCPI_BASE_URL, 'http://ocpi.evtivity.local');
  assert.equal(env.OCPP_STATION_TLS_URL, undefined);
  // The API under the host of each page, so its cookies stay there.
  assert.deepEqual(runtime(docs, 'csms'), {
    apiUrl: 'http://csms.evtivity.local', portalUrl: 'http://portal.evtivity.local', csmsUrl: 'http://csms.evtivity.local', ocppUrl: 'ws://ocpp.evtivity.local',
  });
  assert.deepEqual(runtime(docs, 'portal'), { apiUrl: 'http://portal.evtivity.local' });
});

test('serves an own domain over HTTP, every host name of it', () => {
  const docs = render({ ...DOMAIN, 'gatewayAPI.hosts.csms': 'cockpit.charging.example.com' });
  assert.deepEqual(listeners(docs), ['http/*.charging.example.com HTTP:80']);
  assert.match(routes(docs).join('\n'), /^- cockpit\.charging\.example\.com .*\n- ocpp\.charging\.example\.com/);
  assert.equal(config(docs).CSMS_URL, 'http://cockpit.charging.example.com');
  // A host outside the domain would not fit the listener.
  assert.deepEqual(listeners(render({ ...DOMAIN, 'gatewayAPI.hosts.csms': 'cockpit.example.org' })), ['http HTTP:80']);
  const kept = render(DOMAIN, chart, json('gatewayAPI.ocppHttpHosts', ['ocpp', 'ocpp.evtivity.local']));
  assert.deepEqual(listeners(kept), ['http HTTP:80']);
  assert.equal(routes(kept).at(-1), '- ocpp.evtivity.local />ocpp');
});

test('with a certificate port 80 only redirects', () => {
  const docs = render(HTTPS);
  assert.deepEqual(listeners(docs), ['http HTTP:80', 'https HTTPS:443 web']);
  assert.deepEqual(routes(docs), [
    'https csms.charging.example.com /v1>api /vdv463>api />csms',
    'https ocpp.charging.example.com />ocpp',
    'https portal.charging.example.com /v1>api />portal',
    'https api.charging.example.com />api',
    'https ocpi.charging.example.com />ocpi',
    'http every host redirect https 301',
  ]);
  const env = config(docs);
  assert.equal(env.CORS_ORIGIN, 'https://csms.charging.example.com,https://portal.charging.example.com');
  assert.equal(env.OCPP_STATION_TLS_URL, 'wss://ocpp.charging.example.com');
  assert.equal(env.OCPI_BASE_URL, 'https://ocpi.charging.example.com');
  assert.equal(env.COOKIE_DOMAIN, undefined);
  assert.equal(runtime(docs, 'csms').apiUrl, 'https://csms.charging.example.com');
  assert.equal(runtime(docs, 'csms').ocppUrl, 'wss://ocpp.charging.example.com');

  // Every route names its listener. Without a name it would answer on port 80 too.
  const own = [...PAGE_ROUTES, { host: 'status.example.com', rules: [{ path: '/', service: 'csms' }] }];
  for (const line of routes(render(HTTPS, chart, json('gatewayAPI.routes', own))).slice(0, -1)) assert.match(line, /^https /);
});

test('stations connect without TLS only on the named hosts', () => {
  const docs = render(HTTPS, chart, json('gatewayAPI.ocppHttpHosts', ['ocpp', 'ocpp.evtivity.local']));
  const http = routes(docs).filter((r) => !r.startsWith('https '));
  assert.deepEqual(http, ['http ocpp.charging.example.com,ocpp.evtivity.local />ocpp', 'http every host redirect https 301']);
  assert.equal(routes(render({ ...HTTPS, 'ocpp.enabled': false }, chart, json('gatewayAPI.ocppHttpHosts', ['ocpp']))).filter((r) => r.includes('>ocpp')).length, 0);
});

test('gives the OCPP host a certificate of its own', () => {
  const docs = render({ ...HTTPS, 'gatewayAPI.tls.ocppSecretName': 'stations' });
  assert.deepEqual(listeners(docs), ['http HTTP:80', 'https HTTPS:443 web', 'https-ocpp/ocpp.charging.example.com HTTPS:443 stations']);
  assert.deepEqual(routes(docs).filter((r) => r.startsWith('https-ocpp ')), ['https-ocpp ocpp.charging.example.com />ocpp']);
});

test('keeps listeners and routes written by hand', () => {
  const flags = [...json('gatewayAPI.routes', PAGE_ROUTES), ...json('gatewayAPI.gateway.listeners', PAGE_LISTENERS)];
  const docs = render({ ...OCPI, ...PROXY }, chart, flags);
  assert.deepEqual(listeners(docs), ['http/*.example.com HTTP:80', 'https/*.example.com HTTPS:443 example-com-tls']);
  assert.deepEqual(routes(docs), PAGE_ROUTES.map((r) => `- ${r.host} />${r.rules[0].service}`));
  // Without /v1 on its host a page calls the API host, as before.
  assert.equal(runtime(docs, 'csms').apiUrl, 'https://api.example.com');
  assert.equal(runtime(docs, 'portal').apiUrl, 'https://api.example.com');
  // A host that is no name of a service stays as written.
  assert.equal(routes(render({}, chart, json('gatewayAPI.routes', [...PAGE_ROUTES, { host: 'intranet', rules: [{ path: '/', service: 'csms' }] }]))).at(-1), '- intranet />csms');
  // A second address of the dashboard beside the routes that follow the domain is not its main one.
  const short = ['csms', 'portal', 'api', 'ocpp', 'ocpi'].map((s) => ({ host: s, rules: [{ path: '/v1', service: 'api' }, { path: '/', service: s }].slice(['csms', 'portal'].includes(s) ? 0 : 1) }));
  const second = render(HTTPS, chart, json('gatewayAPI.routes', [...short, { host: 'status.example.com', rules: [{ path: '/', service: 'csms' }] }]));
  assert.equal(config(second).CSMS_URL, 'https://csms.charging.example.com');
  assert.equal(runtime(second, 'csms').apiUrl, 'https://csms.charging.example.com');
  const parents = render(HTTPS, chart, json('gatewayAPI.routes', [{ ...PAGE_ROUTES[0], parentRefs: [{ name: 'other', namespace: 'infra' }] }]));
  assert.deepEqual(ofKind(parents, 'HTTPRoute')[0].spec.parentRefs, [{ name: 'other', namespace: 'infra' }]);
});

test('renders with values that lack the new keys (--reuse-values from 0.1.56)', () => {
  const old = [
    ...['domain', 'hosts', 'tls', 'ocppHttpHosts'].flatMap((k) => json(`gatewayAPI.${k}`, null)),
    ...json('gatewayAPI.gateway.listeners', [{ ...PAGE_LISTENERS[0], hostname: '*.evtivity.local' }]),
    ...json('gatewayAPI.routes', PAGE_ROUTES.map((r) => ({ ...r, host: r.host.replace('example.com', 'evtivity.local') }))),
  ];
  const docs = render(OCPI, chart, old);
  assert.deepEqual(listeners(docs), ['http/*.evtivity.local HTTP:80']);
  assert.equal(routes(docs)[0], '- csms.evtivity.local />csms');
  assert.equal(runtime(docs, 'csms').apiUrl, 'http://api.evtivity.local');
});

test('leaves out only the rules of a service that is off', () => {
  const docs = render({ 'api.enabled': false, 'ocpi.enabled': false });
  assert.deepEqual(routes(docs), ['- csms.evtivity.local />csms', '- ocpp.evtivity.local />ocpp', '- portal.evtivity.local />portal']);
});

test('changed host names restart the pages, a release alone does not', () => {
  const sum = (docs, name) => pod(docs, name).metadata.annotations['checksum/config'];
  const before = render({});
  for (const app of ['csms', 'portal']) {
    assert.equal(sum(render({}), app), sum(before, app));
    assert.notEqual(sum(render(DOMAIN), app), sum(before, app));
    const annotated = render({ [`${app}.podAnnotations.team`]: 'ops' });
    assert.deepEqual(Object.keys(pod(annotated, app).metadata.annotations).sort(), ['checksum/config', 'team']);
  }
});

test('the roaming simulators call the OCPI server inside the cluster', () => {
  const docs = render(DOMAIN);
  for (const name of ['ocpi-sim', 'ocpi-cpo-sim']) {
    const env = Object.fromEntries(pod(docs, name).spec.containers[0].env.map((e) => [e.name, e.value]));
    assert.equal(env.OCPI_SIM_TARGET_ORIGIN, 'http://t-ocpi:7104');
  }
  assert.equal(config(render({ ...DOMAIN, 'ocpi.env.baseUrl': 'https://roaming.example.org' })).OCPI_BASE_URL, 'https://roaming.example.org');
});

test('sets the traffic policy of the Istio gateway only when asked', () => {
  const gateway = (values) => {
    const docs = render(values);
    return [ofKind(docs, 'Gateway')[0].spec.infrastructure, docs.find((d) => d.metadata.name === 't-gateway')?.data.service];
  };
  assert.deepEqual(gateway({ 'istio.enabled': true }), [undefined, undefined]);
  const [infrastructure, service] = gateway({ 'istio.enabled': true, 'istio.externalTrafficPolicy': 'Local' });
  assert.deepEqual(infrastructure, { parametersRef: { group: '', kind: 'ConfigMap', name: 't-gateway' } });
  assert.equal(service, 'spec:\n  externalTrafficPolicy: Local\n');
  // Envoy Gateway reads another kind of parameters, and its default is Local.
  assert.deepEqual(gateway({ 'istio.externalTrafficPolicy': 'Local' }), [undefined, undefined]);
  refused({ 'istio.externalTrafficPolicy': 'local' }, /externalTrafficPolicy "local" is not supported/);
});

test('refuses what cannot work', () => {
  refused({ ...HTTPS, 'api.env.trustProxy': '' }, /api\.env\.trustProxy is required/);
  refused({ ...HTTPS, 'gatewayAPI.gateway.create': false, 'gatewayAPI.parentRefs[0].name': 'gw' }, /needs gatewayAPI\.gateway\.create/);
  refused({ ...DOMAIN, 'gatewayAPI.tls.ocppSecretName': 'x' }, /ocppSecretName needs gatewayAPI\.tls\.secretName/);
  refused(HTTPS, /exclude each other/, json('gatewayAPI.gateway.listeners', PAGE_LISTENERS));
  refused({ 'gatewayAPI.domain': 'https://example.com' }, /take a host name/);
  refused({ 'gatewayAPI.hosts.csms': 'csms' }, /take a host name/);
  refused({ 'gatewayAPI.hosts.dashboard': 'a.example.com' }, /hosts\.dashboard is not supported/);
});

test('the notes and warnings name how stations connect', () => {
  const dir = mkdtempSync(join(tmpdir(), 'notes-'));
  dirs.push(dir);
  for (const name of ['Chart.yaml', 'values.yaml', 'templates', 'redis', 'files', 'dashboards', 'alerting']) cpSync(join(chart, name), join(dir, name), { recursive: true });
  writeFileSync(join(dir, 'templates/zz-notes.yaml'), 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: notes }\ndata:\n  notes: {{ include (print $.Template.BasePath "/NOTES.txt") . | quote }}\n');
  const notes = (values, flags) => render(values, dir, flags).find((d) => d.metadata.name === 'notes').data.notes;

  const plain = notes({});
  assert.match(plain, /WARNING: the Gateway has no HTTPS listener/);
  assert.match(plain, /ws:\/\/ocpp\.evtivity\.local\/<stationId> \(no TLS/);
  assert.doesNotMatch(plain, /wss:\/\/ocpp\./);
  const both = notes(HTTPS, json('gatewayAPI.ocppHttpHosts', ['ocpp']));
  assert.match(both, /Host names .*\n  - csms\.charging\.example\.com\n/);
  assert.match(both, /wss:\/\/ocpp\.charging\.example\.com\/<stationId> \(recommended\)/);
  assert.match(both, /WARNING: stations may connect without TLS to ws:\/\/ocpp\.charging\.example\.com\.\nThe password/);
  assert.doesNotMatch(both, /no HTTPS listener/);
  const secure = notes(HTTPS);
  assert.doesNotMatch(secure, /ws:\/\/ocpp/);
  assert.doesNotMatch(secure, /WARNING: stations/);
  const byHand = notes(PROXY, json('gatewayAPI.gateway.listeners', PAGE_LISTENERS));
  assert.match(byHand, /ws:\/\/ocpp[\s\S]*wss:\/\/ocpp/);
});

test('only the helper reads the host names, routes and listeners', () => {
  const RAW = /gatewayAPI(\.gateway\.listeners|\.(domain|hosts|tls|ocppHttpHosts|routes)\b)|get \.Values\.gatewayAPI/;
  const files = readdirSync(join(chart, 'templates'), { recursive: true }).filter((f) => /\.(yaml|txt|tpl)$/.test(f));
  assert.ok(files.length > 50);
  for (const file of files) {
    let text = readFileSync(join(chart, 'templates', file), 'utf8');
    if (file === '_helpers.tpl') {
      const from = text.indexOf('{{- define "evtivity-csms.addresses" -}}');
      text = text.slice(0, from) + text.slice(text.indexOf('{{- end }}\n', from));
    }
    // Comments and messages may name them.
    for (const code of text.match(/\{\{[\s\S]*?\}\}/g) ?? []) {
      if (/^\{\{-? ?\/\*/.test(code)) continue;
      assert.doesNotMatch(code, RAW, `${file}: ${code}`);
    }
  }
});
