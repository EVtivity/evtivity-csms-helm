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
