// The OCPP server's TLS Secret: every key it names is required, so an install that loses one stops at
// its start. clientCa false names no ca.crt (the CSMS signs and trusts its own certificates).
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { ofKind, render } from './render.mjs';

const tlsKeys = (values = {}) => {
  const docs = render({ 'ocpp.tls.enabled': true, 'ocpp.tls.certSecret': 't-ocpp-tls', ...values });
  const ocpp = ofKind(docs, 'Deployment').find(({ metadata }) => metadata.name.endsWith('-ocpp'));
  return Object.fromEntries(ocpp.spec.template.spec.containers[0].env
    .filter(({ name }) => /^OCPP_TLS_.*_PEM$/.test(name))
    .map(({ name, valueFrom }) => [name, valueFrom.secretKeyRef]));
};
const CERTIFICATE = {
  OCPP_TLS_CERT_PEM: { name: 't-ocpp-tls', key: 'tls.crt' },
  OCPP_TLS_KEY_PEM: { name: 't-ocpp-tls', key: 'tls.key' },
};

test('the ocpp pod does not start without a key of its TLS Secret, ca.crt included', () => {
  const all = { ...CERTIFICATE, OCPP_TLS_CA_PEM: { name: 't-ocpp-tls', key: 'ca.crt' } };
  assert.deepEqual(tlsKeys(), all);
  // helm upgrade --reuse-values from a chart before clientCa brings no value: never the same as false.
  assert.deepEqual(tlsKeys({ 'ocpp.tls.clientCa': null }), all);
});

test('ocpp.tls.clientCa false: the pod needs no ca.crt', () => {
  assert.deepEqual(tlsKeys({ 'ocpp.tls.clientCa': false }), CERTIFICATE);
});

test('the CSMS knows both hosts of the OCPP server, so it signs no certificate for either', () => {
  const env = (values) => ofKind(render(values), 'ConfigMap').map(({ data }) => data).find((data) => data.CSMS_URL);
  const both = env({ 'gatewayAPI.domain': 'charging.example.com', 'api.env.stationTlsUrl': 'wss://ocpp-tls.example.com:8443' });
  assert.equal(both.OCPP_STATION_TLS_URL, 'wss://ocpp-tls.example.com:8443');
  assert.match(both.OCPP_PUBLIC_URL, /^wss?:\/\/ocpp\.charging\.example\.com$/);
  // Also before the installation has HTTPS: a charger authority made now keeps its limits for years.
  const http = env({ 'gatewayAPI.domain': 'charging.example.com' });
  assert.equal(http.OCPP_STATION_TLS_URL, undefined);
  assert.equal(http.OCPP_PUBLIC_URL, 'ws://ocpp.charging.example.com');
});
