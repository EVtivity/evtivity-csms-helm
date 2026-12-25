// The OCPP server's TLS Secret: the certificate and its key are required, the authority of your own
// client certificates is not (the CSMS signs and trusts its own).
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { ofKind, render } from './render.mjs';

test('the ocpp pod starts without ca.crt in its TLS Secret, never without the certificate', () => {
  const docs = render({ 'ocpp.tls.enabled': true, 'ocpp.tls.certSecret': 't-ocpp-tls' });
  const ocpp = ofKind(docs, 'Deployment').find(({ metadata }) => metadata.name.endsWith('-ocpp'));
  const env = ocpp.spec.template.spec.containers[0].env;
  const ref = (name) => env.find((e) => e.name === name).valueFrom.secretKeyRef;
  assert.deepEqual(ref('OCPP_TLS_CA_PEM'), { name: 't-ocpp-tls', key: 'ca.crt', optional: true });
  assert.deepEqual(ref('OCPP_TLS_CERT_PEM'), { name: 't-ocpp-tls', key: 'tls.crt' });
  assert.deepEqual(ref('OCPP_TLS_KEY_PEM'), { name: 't-ocpp-tls', key: 'tls.key' });
});

test('the CSMS knows both hosts of the OCPP server, so it signs no certificate for either', () => {
  const env = (values) => ofKind(render(values), 'ConfigMap').map(({ data }) => data).find((data) => data.CSMS_URL);
  const both = env({ 'gatewayAPI.domain': 'charging.example.com', 'api.env.stationTlsUrl': 'wss://ocpp-tls.example.com:8443' });
  assert.equal(both.OCPP_STATION_TLS_URL, 'wss://ocpp-tls.example.com:8443');
  assert.match(both.OCPP_PUBLIC_URL, /^wss?:\/\/ocpp\.charging\.example\.com$/);
  assert.equal(env({ 'gatewayAPI.domain': 'charging.example.com' }).OCPP_PUBLIC_URL, undefined);
});
